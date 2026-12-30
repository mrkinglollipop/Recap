import XCTest
import GRDB
@testable import Recap

/// Separate at a tapped sentence: the split lands at that sentence's first word, inside its chunk,
/// and the processing reader and Home's snapshot both give each side its own words.
final class SentenceSeparateTests: XCTestCase {
    private let longChunk = "Because they buy the credits. You don't lose them. Does that make sense?"

    /// A word-timed chunk: each word is 300 ms long, starting at its offset from `start`.
    @discardableResult
    private func timedChunk(_ f: QueueFixture, _ text: String, start: Int64, end: Int64, offsets: [Int64]) throws -> Int64 {
        let tokens = text.split(separator: " ").map(String.init)
        XCTAssertEqual(tokens.count, offsets.count)
        let words = zip(tokens, offsets).map { word, offset in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(start + offset), endUnixMilliseconds: UInt64(start + offset + 300), text: word)
        }
        var id: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words) VALUES(1,?,?,?,'fixture',?)",
                           arguments: [Double(start) / 1000, Double(end) / 1000, text, try TranscriptWordCodec.encode(words, chunkStart: UInt64(start))])
            id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)", arguments: [start, end])
        }
        return id
    }
    /// "Hello there." then the long chunk, whose three sentences start 0, 5 and 10 s into it, then
    /// any `after` chunks (no word timings) on the segment given.
    private func fixture(firstWordOffset: Int64 = 0, after: [(text: String, start: Int64, end: Int64, segment: Int64)] = []) throws -> (f: QueueFixture, id: Int64, long: Int64) {
        let f = try QueueFixture()
        try timedChunk(f, "Hello there.", start: t0, end: t0 + 10_000, offsets: [0, 400])
        let long = try timedChunk(f, longChunk, start: t0 + 10_000, end: t0 + 30_000,
                                  offsets: [firstWordOffset, 500, 1_000, 1_500, 2_000, 5_000, 5_400, 5_800, 6_200, 10_000, 10_300, 10_600, 10_900])
        for chunk in after { try f.chunk(chunk.text, chunk.start, chunk.end, segment: chunk.segment) }
        try f.builder.drain()
        let id = try XCTUnwrap(f.store.conversations().first).id
        return (f, id, long)
    }
    private func operations(_ f: QueueFixture) -> ConversationOperations {
        ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
    }
    private func lines(_ f: QueueFixture, _ id: Int64) throws -> [ProcessingStore.TranscriptLine] {
        try f.database.queue.read { try XCTUnwrap(ConversationTranscript.read($0, conversationID: id, store: f.store)).lines }
    }
    private func cards(_ f: QueueFixture) throws -> [RecapConversation] {
        try TranscriptRepository(database: f.database, root: f.uploads, rewriteAfterCommit: false).recapSnapshot().conversations
    }

    func testOnlyAnUnwrittenPartFromSeparateGetsAFreshFirstRecapReference() throws {
        let (f, id, _) = try fixture()
        let job = try XCTUnwrap(f.desired(id).first)
        let body = Data("fixture request".utf8)
        func reference(_ job: ProcessingQueue.Job) throws -> ServerFirstRecapReference? {
            try f.database.queue.read { try ServerFirstRecapReference.make($0, job: job, requestBodies: [body]) }
        }
        let first = try XCTUnwrap(reference(job))
        XCTAssertEqual(try reference(job), first)
        try f.extract(id, extraction(title: "Saved", items: []))
        XCTAssertNil(try reference(job))

        try operations(f).separate(id, atTime: t0 + 15_000)
        let right = try XCTUnwrap(f.store.conversations().last)
        let freshJob = try XCTUnwrap(f.desired(right.id).first)
        let fresh = try XCTUnwrap(reference(freshJob))
        XCTAssertEqual(fresh.libraryID, first.libraryID)
        XCTAssertNotEqual(fresh.inputSHA256, first.inputSHA256)
    }

    func testDeviceUpdateCountsTheRightSideOfACutChunkInItsBaseline() async throws {
        let (f, id, _) = try fixture()
        let cut = t0 + 15_000
        try operations(f).separate(id, atTime: cut)
        let right = try XCTUnwrap(f.store.conversations().first { $0.startTime == cut })
        XCTAssertTrue(try lines(f, right.id).contains { $0.wordRange != nil })
        let onDevice = Flag(); onDevice.value = true
        let runner = f.p7Runner([P7FakeExtractor()], onDevice: onDevice, clock: Box(t0 + 16 * 60_000))
        _ = await runner.pass()
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(right.id)))
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='{}' WHERE id=?", arguments: [right.id])
            try ExtractionJobs.queueOwnerUpdate(db, conversation: right.id, settings: f.settings, now: f.now)
        }

        let updated = await runner.pass()

        XCTAssertEqual(updated, 1)
        let speech: Int64? = try f.scalar("SELECT recap_speech_ms FROM conversation WHERE id=?", [right.id])
        XCTAssertEqual(speech, 15_000)
    }

    func testSentenceSplitPutsEarlierWordsLeftAndLaterWordsRightEverywhere() throws {
        let (f, id, long) = try fixture()
        // The rows Separate mode shows for the long chunk, and the clock the tapped one sends.
        let card = try XCTUnwrap(cards(f).first)
        let rows = try f.database.queue.read { try TranscriptCut.sentences($0, lines: card.lines) }[long] ?? []
        XCTAssertEqual(rows.map(\.firstWord), [0, 5, 9])
        let tapped = rows[1]
        XCTAssertTrue(tapped.text.hasPrefix("You don't lose them."))
        let point = Int64((tapped.start * 1000).rounded())
        XCTAssertEqual(point, t0 + 15_000)

        try operations(f).separate(id, atTime: point)
        let rowsAfter = try f.store.conversations()
        XCTAssertEqual(rowsAfter.count, 2)
        XCTAssertEqual(rowsAfter[1].startTime, point, "the new conversation starts at the tapped sentence")
        let left = try lines(f, rowsAfter[0].id), right = try lines(f, rowsAfter[1].id)
        XCTAssertTrue(left.map(\.text).joined(separator: " ").hasSuffix("the credits."))
        XCTAssertFalse(left.contains { $0.text.contains("lose") })
        XCTAssertEqual(right.first?.chunkID, long)
        XCTAssertEqual(right.first?.wordRange?.lowerBound, 5, "pieces keep their place in the chunk's words")
        XCTAssertTrue(right.first?.text.hasPrefix("You don't lose them.") == true)
        XCTAssertFalse(right.contains { $0.text.contains("credits") })

        let split = try cards(f)
        XCTAssertEqual(split.count, 2)
        XCTAssertNotEqual(split[0].id, split[1].id)
        XCTAssertTrue(split[0].lines.map(\.text).joined(separator: " ").hasSuffix("the credits."))
        XCTAssertEqual(split[1].lines.first?.id, long)
        XCTAssertEqual(split[1].lines.first?.firstWord, 5)
        XCTAssertTrue(split[1].lines.first?.text.hasPrefix("You don't lose them.") == true)
        XCTAssertFalse(split[1].lines.contains { $0.text.contains("credits") })
    }

    func testUndoRestoresOneConversationWithTheChunkWhole() throws {
        let (f, id, long) = try fixture()
        let before = try lines(f, id)
        let token = try operations(f).separate(id, atTime: t0 + 15_000)
        XCTAssertEqual(try f.store.conversations().count, 2)
        try operations(f).undo(token)
        let after = try f.store.conversations()
        XCTAssertEqual(after.map(\.id), [id])
        XCTAssertEqual(try lines(f, id), before)
        let card = try XCTUnwrap(cards(f).first)
        XCTAssertEqual(try cards(f).count, 1)
        XCTAssertEqual(card.lines.last?.id, long)
        XCTAssertEqual(card.lines.last?.firstWord, 0)
        XCTAssertEqual(card.lines.last?.text, longChunk)
    }

    /// SEP3: several cuts in one Separate make every part in one rebuild, and one Undo puts the conversation back whole.
    func testSeveralCutsAtOnceAndOneUndo() throws {
        let (f, id, long) = try fixture()
        let before = try lines(f, id)
        let tokens = try operations(f).separate(id, atTimes: [t0 + 20_000, t0 + 10_000])
        XCTAssertEqual(tokens.count, 2)
        let parts = try f.store.conversations()
        XCTAssertEqual(parts.map(\.startTime), [t0, t0 + 10_000, t0 + 20_000])
        XCTAssertTrue(try lines(f, parts[2].id).first?.text.hasPrefix("Does that make sense?") == true)
        XCTAssertThrowsError(try operations(f).separate(parts[1].id, atTimes: [t0 + 15_000, t0 + 25_000]), "one bad cut refuses them all")
        XCTAssertEqual(try f.store.conversations().count, 3)

        try operations(f).undo(tokens)
        XCTAssertEqual(try f.store.conversations().map(\.id), [id])
        XCTAssertEqual(try lines(f, id), before)
        XCTAssertEqual(try cards(f).first?.lines.last?.id, long)
    }

    func testChunkLevelSplitIsUnchanged() throws {
        let (f, id, long) = try fixture()
        try operations(f).separate(id, atTime: t0 + 10_000)
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1].startTime, t0 + 10_000)
        XCTAssertEqual(try lines(f, rows[0].id).map(\.text), ["Hello there."])
        let right = try lines(f, rows[1].id)
        XCTAssertEqual(right.map(\.chunkID), [long])
        XCTAssertNil(right.first?.wordRange)
        XCTAssertEqual(right.first?.text, longChunk)
        XCTAssertEqual(try cards(f).map { $0.lines.map(\.firstWord) }, [[0], [0]])
    }

    /// The stored words can't start before their chunk: the codec keeps offsets from the chunk's
    /// start and drops a negative one, so every decoded word clocks at or after the chunk's start.
    /// The real case is a first word heard after the chunk's start; its clock is still the chunk's
    /// start, so tapping that chunk separates at it, as a whole line or as a speaker piece.
    func testFirstWordAfterTheChunkStartLandsOnTheTappedChunk() throws {
        XCTAssertNil(TranscriptWordCodec.decode("[[-200,100,\"Because\"]]", chunkStart: UInt64(t0)), "no stored word starts before its chunk")
        let (f, id, long) = try fixture(firstWordOffset: 200)
        let all = try lines(f, id)
        XCTAssertEqual(all.last?.words?.first?.startUnixMilliseconds, UInt64(t0 + 10_200))
        // As a speaker piece the line starts at its first word's clock: the chunk's start.
        var piece = ProcessingStore.TranscriptLine(chunkID: long, segmentID: 1, segmentUID: "00000000-0000-0000-0000-000000000001",
                                                   startTime: t0 + 10_000, endTime: t0 + 12_300, text: "Because they buy the credits.",
                                                   words: all.last?.words.map { Array($0.prefix(5)) }, wordRange: 0..<5)
        piece.speaker = "Voice 1"
        let cut = try f.database.queue.read { try ConversationOperations.cut($0, [all[0], piece], at: t0 + 10_000) }
        XCTAssertEqual(cut?.line, 1)
        XCTAssertEqual(cut?.word, 0)

        try operations(f).separate(id, atTime: t0 + 10_000)
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1].startTime, t0 + 10_000)
        XCTAssertEqual(try lines(f, rows[1].id).first?.chunkID, long)
        XCTAssertEqual(try lines(f, rows[1].id).first?.text, longChunk)
    }

    // MARK: - Review fixes

    private var point: Int64 { t0 + 15_000 }

    /// Flow 12's transaction (steps 1 to 6) over one range on segment 1. `widen` stands in for the
    /// audio frames' widening of the forgotten range, on each side.
    private func forget(_ f: QueueFixture, _ start: Int64, _ end: Int64, widen: Int64 = 0, journal: Bool = false) throws {
        let repository = try TranscriptRepository(database: f.database, root: f.uploads, rewriteAfterCommit: false)
        if widen > 0 {
            repository.widenForTests = { ForgottenRange(start: $0.start - widen, end: $0.end + widen, chosenStart: $0.start, chosenEnd: $0.end) }
        }
        let steps = ForgetSteps(repository: repository, builder: f.builder, store: f.store, settings: { f.settings })
        try f.database.queue.write { db in
            let hulls = try steps.step1(db, ranges: [ForgetRange(segmentID: 1, start: start, end: end)])
            try steps.apply(db, hulls: hulls, journal: journal)
        }
    }
    private func searchHits(_ f: QueueFixture, _ word: String) throws -> Int {
        try f.count("SELECT COUNT(*) FROM transcript_fts WHERE transcript_fts MATCH ?", [word])
    }

    /// Deleting the right card of a sentence Separate forgets only its words: the cut line keeps
    /// the left's words (same chunk id, ending at the cut), and the left card is untouched.
    func testForgetOfTheRightHalfKeepsTheLeftWordsOfTheCutLine() throws {
        let (f, id, long) = try fixture()
        try operations(f).separate(id, atTime: point)
        let right = try XCTUnwrap(f.store.conversations().last)
        try forget(f, right.startTime, right.endTime)
        XCTAssertEqual(try f.store.conversations().map(\.id), [id])
        let left = try lines(f, id)
        XCTAssertEqual(left.map(\.text), ["Hello there.", "Because they buy the credits."])
        XCTAssertEqual(left.last?.chunkID, long, "the cut line keeps its id")
        XCTAssertEqual(left.last?.words?.count, 5)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE id=? AND CAST(round(end_time*1000) AS INTEGER)=?", [long, point]), 1)
        XCTAssertEqual(try searchHits(f, "lose"), 0, "the right's words are gone from search")
        XCTAssertEqual(try searchHits(f, "credits"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 1)
        XCTAssertEqual(try cards(f).map { $0.lines.map(\.text) }, [["Hello there.", "Because they buy the credits."]])
    }

    /// Deleting the left card keeps the right's words of the cut line in the right card.
    func testForgetOfTheLeftHalfKeepsTheRightWordsOfTheCutLine() throws {
        let (f, id, long) = try fixture()
        try operations(f).separate(id, atTime: point)
        let rows = try f.store.conversations()
        let right = try XCTUnwrap(rows.last).id
        XCTAssertNotEqual(right, id)
        try forget(f, rows[0].startTime, rows[0].endTime)
        let after = try f.store.conversations()
        XCTAssertEqual(after.map(\.id), [right])
        XCTAssertEqual(after.first?.startTime, point)
        let kept = try lines(f, right)
        XCTAssertEqual(kept.map(\.text), ["You don't lose them. Does that make sense?"])
        XCTAssertEqual(kept.first?.chunkID, long)
        XCTAssertEqual(kept.first?.words?.count, 8)
        XCTAssertEqual(try searchHits(f, "credits"), 0, "the left's words are gone from search")
        XCTAssertEqual(try searchHits(f, "lose"), 1)
        XCTAssertEqual(try cards(f).map { $0.lines.map(\.text) }, [["You don't lose them. Does that make sense?"]])
    }

    /// The recap of the card a half's delete keeps: its summary row as it was, owner fields included.
    private func recap(_ f: QueueFixture, _ id: Int64) throws -> [String] {
        try f.rows("SELECT body,run_id,input_rev,title_owner_edited FROM summary WHERE scope='conversation' AND scope_key=?", [String(id)]).map {
            "\($0["body"] as String)|\($0["run_id"] as Int64?)|\($0["input_rev"] as Int64)|\($0["title_owner_edited"] as Int64)"
        }
    }

    /// The forgotten range's audio widening runs ~20 ms into the kept card, inside the cut line only.
    /// Deleting either half leaves the other card's recap, owner fields and summary row as they were,
    /// with nothing queued: recaps are never rewritten automatically.
    func testWidenedForgetOfOneHalfLeavesTheOtherCardsRecapUntouched() throws {
        for deleteLeft in [true, false] {
            let (f, id, long) = try fixture()
            try operations(f).separate(id, atTime: point)
            let rows = try f.store.conversations()
            XCTAssertEqual(rows.count, 2)
            let gone = deleteLeft ? rows[0] : rows[1], kept = deleteLeft ? rows[1].id : rows[0].id
            try f.extract(kept, extraction(title: "Kept", items: []))
            try f.write { try $0.execute(sql: "UPDATE summary SET title_owner_edited=1 WHERE scope='conversation' AND scope_key=?", arguments: [String(kept)]) }
            let before = try recap(f, kept)
            XCTAssertEqual(before.count, 1)
            let versions = try f.count("SELECT COUNT(*) FROM recap_version")
            XCTAssertTrue(try f.desired(kept).isEmpty)

            try forget(f, gone.startTime, gone.endTime, widen: 20)
            XCTAssertEqual(try f.store.conversations().map(\.id), [kept], "deleteLeft: \(deleteLeft)")
            XCTAssertEqual(try f.count("SELECT end_time-start_time FROM forgotten_range"), Int(gone.endTime - gone.startTime + 40), "the audio is widened")
            XCTAssertEqual(try recap(f, kept), before, "the kept card's recap and owner fields stay: deleteLeft \(deleteLeft)")
            XCTAssertTrue(try f.desired(kept).isEmpty, "nothing is queued for the kept card: deleteLeft \(deleteLeft)")
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [kept]), 0)
            XCTAssertLessThanOrEqual(try f.count("SELECT COUNT(*) FROM recap_version"), versions)
            let text = try lines(f, kept).map(\.text)
            XCTAssertEqual(text.last, deleteLeft ? "You don't lose them. Does that make sense?" : "Because they buy the credits.")
            XCTAssertEqual(try lines(f, kept).last?.chunkID, long)
            XCTAssertEqual(try searchHits(f, deleteLeft ? "credits" : "lose"), 0)
        }
    }

    /// The forget's journal row carries the cut, so a replay after restoring a snapshot from before
    /// the Separate (no ledger row there, the line whole) still keeps the other side's words.
    func testJournalReplayAfterARestoreFromBeforeTheSeparateKeepsTheOtherSide() throws {
        let (f, id, _) = try fixture()
        try operations(f).separate(id, atTime: point)
        let right = try XCTUnwrap(f.store.conversations().last)
        try forget(f, right.startTime, right.endTime, journal: true)
        let payload = try XCTUnwrap(f.rows("SELECT payload FROM owner_action WHERE kind='forget'").first?["payload"] as String?)
        XCTAssertEqual(OwnerJournal.ranges(payload).first?.cuts, [point])

        let (g, gid, long) = try fixture()
        XCTAssertEqual(try g.count("SELECT COUNT(*) FROM conversation_adjustment"), 0)
        try g.write { try $0.execute(sql: "INSERT INTO owner_action(uid,kind,at,payload) VALUES('restored','forget',1,?)", arguments: [payload]) }
        let journal = OwnerJournal(database: g.database, repository: try TranscriptRepository(database: g.database, root: g.uploads, rewriteAfterCommit: false),
                                   builder: g.builder, store: g.store, settings: { g.settings })
        try journal.replay()
        XCTAssertEqual(try lines(g, gid).map(\.text), ["Hello there.", "Because they buy the credits."])
        XCTAssertEqual(try lines(g, gid).last?.chunkID, long)
        XCTAssertEqual(try searchHits(g, "lose"), 0)
        XCTAssertEqual(try searchHits(g, "credits"), 1)
    }

    /// Deleting one piece of the cut line from the recap page (its span ends at its last word, not
    /// at the cut) keeps the other piece in the other card.
    func testForgetOfOnePieceOfTheCutLineKeepsTheOtherPiece() throws {
        let (f, id, long) = try fixture()
        try operations(f).separate(id, atTime: point)
        let right = try XCTUnwrap(f.store.conversations().last).id
        let piece = try XCTUnwrap(lines(f, id).last)
        XCTAssertEqual(piece.wordRange, 0..<5)
        try forget(f, piece.startTime, piece.endTime)
        XCTAssertEqual(try f.store.conversations().map(\.id), [id, right])
        XCTAssertEqual(try lines(f, id).map(\.text), ["Hello there."])
        XCTAssertEqual(try lines(f, right).map(\.text), ["You don't lose them. Does that make sense?"])
        XCTAssertEqual(try lines(f, right).first?.chunkID, long)
        XCTAssertEqual(try searchHits(f, "credits"), 0)
    }

    /// A range that holds only some words of one side of the cut line can't keep the rest apart:
    /// it is refused, nothing is deleted, and the owner sees the message (not "ForgetError error 4").
    func testForgetOfSomeWordsOfOneSideIsRefusedWithTheOwnersMessage() throws {
        let (f, id, long) = try fixture()
        try operations(f).separate(id, atTime: point)
        XCTAssertThrowsError(try forget(f, t0 + 10_000, t0 + 11_000)) {
            XCTAssertEqual($0 as? ForgetError, .separatedLine(long))
            XCTAssertEqual($0.localizedDescription, ForgetError.separatedLineMessage)
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM transcript_chunk WHERE id=?", [long]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM forgotten_range"), 0)
        XCTAssertTrue(try lines(f, id).contains { $0.chunkID == long }, "the left keeps its words")
    }

    /// A fixed word in the cut line moves the cut to that line's start. A Forget that later splits
    /// the right card is not the owner's Separate: the right card keeps its owner-edited recap.
    func testLaterForgetSplitOfAMovedRightHalfKeepsItsOwnerFields() throws {
        let (f, id, long) = try fixture(after: [("Middle talk", t0 + 100_000, t0 + 110_000, 1), ("Workshop talk", t0 + 200_000, t0 + 210_000, 1)])
        try operations(f).separate(id, atTime: point)
        let right = try XCTUnwrap(f.store.conversations().last).id
        try f.write { try $0.execute(sql: "UPDATE transcript_chunk SET words=NULL,owner_edited=1 WHERE id=?", arguments: [long]) }
        try f.write { try self.operations(f).rebuild($0) }
        XCTAssertEqual(try f.store.conversations().map(\.id), [id, right])
        XCTAssertEqual(try f.store.conversations().last?.startTime, t0 + 10_000, "the cut moved to the line's start")
        try f.extract(right, extraction(title: "Right", items: []))
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET title_owner_edited=1 WHERE scope='conversation' AND scope_key=?", arguments: [String(right)])
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE text='Middle talk'")
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(1,?,?,?,?,'none')",
                           arguments: [t0 + 100_000, t0 + 110_000, t0 + 100_000, t0 + 110_000])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'replaced',?,?,1,0)",
                           arguments: [t0 + 100_000, t0 + 110_000])
        }
        try f.builder.drain()
        XCTAssertEqual(try f.store.conversations().count, 3, "the forget split the right card")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM summary WHERE scope='conversation' AND scope_key=? AND title_owner_edited=1", [String(right)]), 1)
    }

    /// An edit clears the cut chunk's word timings: builder and readers both keep it whole, on the
    /// right, and the cut moves to the chunk's start. The right side is never empty.
    func testEditAfterTheCutPutsTheWholeChunkOnTheRight() throws {
        let (f, id, long) = try fixture()
        try operations(f).separate(id, atTime: point)
        let right = try XCTUnwrap(f.store.conversations().last).id
        try f.write { try $0.execute(sql: "UPDATE transcript_chunk SET words=NULL,owner_edited=1 WHERE id=?", arguments: [long]) }
        // Before any rebuild: the readers already agree.
        XCTAssertEqual(try lines(f, id).map(\.text), ["Hello there."])
        XCTAssertEqual(try lines(f, right).map(\.chunkID), [long])
        XCTAssertNil(try lines(f, right).first?.wordRange)
        XCTAssertEqual(try cards(f).map { $0.lines.map(\.text) }, [["Hello there."], [longChunk]])

        try f.write { try self.operations(f).rebuild($0) }
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.map(\.id), [id, right])
        XCTAssertEqual(rows[1].startTime, t0 + 10_000, "the cut moved to the chunk's start")
        XCTAssertEqual(try lines(f, id).map(\.text), ["Hello there."])
        XCTAssertEqual(try lines(f, right).map(\.text), [longChunk])
    }

    /// Only the owner's Separate points cut words: any other edge inside a word-timed chunk keeps
    /// the chunk whole, by its start.
    func testOtherEdgesKeepAWordTimedChunkWhole() throws {
        let (f, _, _) = try fixture()
        XCTAssertEqual(try f.store.transcriptLines(startTime: t0, endTime: point).map(\.text), ["Hello there.", longChunk])
        XCTAssertEqual(try f.store.transcriptLines(startTime: point, endTime: t0 + 30_000), [])
    }

    /// Undo of a sentence Separate never absorbs a next conversation that starts exactly where the
    /// cut chunk ends.
    func testUndoKeepsAContiguousNextConversation() throws {
        let (f, id, _) = try fixture(after: [("Next topic here.", t0 + 30_000, t0 + 40_000, 1)])
        try operations(f).separate(id, atTime: t0 + 30_000)
        let next = try XCTUnwrap(f.store.conversations().last).id
        let token = try operations(f).separate(id, atTime: point)
        XCTAssertEqual(try f.store.conversations().count, 3)
        try operations(f).undo(token)
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.map(\.id), [id, next])
        XCTAssertEqual(rows.map(\.startTime), [t0, t0 + 30_000])
        XCTAssertEqual(try lines(f, next).map(\.text), ["Next topic here."])
    }

    /// Both halves have their own recaps and the right half holds a later whole chunk: Undo still
    /// restores the one conversation the Separate cut.
    func testUndoAfterBothHalvesHaveRecapsRestoresOneConversation() throws {
        let (f, id, long) = try fixture(after: [("Next topic here.", t0 + 30_000, t0 + 40_000, 1)])
        try f.extract(id, extraction(items: []))
        let token = try operations(f).separate(id, atTime: point)
        let halves = try f.store.conversations().map(\.id)
        XCTAssertEqual(halves.count, 2)
        for half in halves { try f.extract(half, extraction(title: "Half \(half)", items: [])) }
        try operations(f).undo(token)
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.map(\.id), [id])
        XCTAssertEqual(rows.first?.endTime, t0 + 40_000)
        XCTAssertEqual(try lines(f, id).map(\.text), ["Hello there.", longChunk, "Next topic here."])
        XCTAssertEqual(try cards(f).count, 1)
        XCTAssertEqual(try cards(f).first?.lines.first(where: { $0.id == long })?.firstWord, 0)
    }

    /// New audio on an overlapping stream after the cut, untimed and across the cut point: only
    /// the chunk the cut was made in decides it, so the cut stays at the tapped word and the new
    /// line goes whole by its start, to the left, in the builder and in both readers.
    func testLaterOverlappingStreamJoinsTheLeftByItsStart() throws {
        let (f, id, long) = try fixture()
        try operations(f).separate(id, atTime: point)
        let right = try XCTUnwrap(f.store.conversations().last).id
        try f.chunk("Other stream.", t0 + 12_000, t0 + 20_000, segment: 2)
        try f.builder.drain()
        let rows = try f.store.conversations()
        XCTAssertEqual(rows.map(\.id), [id, right])
        XCTAssertEqual(rows[1].startTime, point)
        XCTAssertEqual(rows[0].endTime, t0 + 20_000, "the left group holds the overlapping line")
        XCTAssertTrue(try lines(f, id).contains { $0.text == "Other stream." })
        XCTAssertEqual(try lines(f, right).first?.chunkID, long)
        XCTAssertEqual(try lines(f, right).first?.wordRange?.lowerBound, 5)
        XCTAssertTrue(try lines(f, right).first?.text.hasPrefix("You don't lose them.") == true)
        XCTAssertFalse(try lines(f, right).contains { $0.text == "Other stream." })
        XCTAssertTrue(try lines(f, id).contains { $0.chunkID == long && $0.wordRange == 0..<5 }, "the left keeps the cut chunk's first words")
        let owned = try f.database.queue.read { try TranscriptCut.ownedCuts($0) }
        XCTAssertEqual(owned, [long: [point]], "the overlapping line never owns or moves the cut")
        let bounded = try f.database.queue.read { try TranscriptCut.ownedCuts($0, to: point) }
        XCTAssertEqual(bounded, owned, "a cut at the span's end is still read")
        let before = try f.database.queue.read { try TranscriptCut.ownedCuts($0, to: point - 1) }
        XCTAssertTrue(before.isEmpty, "a cut after the span's end is not read")
        let split = try cards(f)
        XCTAssertEqual(split.count, 2)
        XCTAssertEqual(split[1].lines.first?.id, long)
        XCTAssertEqual(split[1].lines.first?.firstWord, 5)
        XCTAssertTrue(split[0].lines.contains { $0.text == "Other stream." })
    }

    func testSourcedItemsFollowTheirTranscriptAcrossAnOverlappingSentenceCut() throws {
        let (f, left, long) = try fixture()
        try f.extract(left, extraction(items: []))
        let run: Int64 = try XCTUnwrap(f.rows("SELECT id FROM run WHERE kind='extract'").first)["id"]
        try operations(f).separate(left, atTime: point)
        let right = try XCTUnwrap(f.store.conversations().last).id
        try f.chunk("Other stream.", t0 + 12_000, t0 + 20_000, segment: 2)
        try f.write { db in
            // A replaced segment can leave a citation whose clock no longer has a transcript piece.
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(3,0.0,'00000000-0000-0000-0000-000000000003')")
            let items: [(String, [Int64], Int64)] = [
                ("left-item", [2], point + 1_000), ("right-item", [1], point), ("uncertain-item", [1, 3], point)
            ]
            for (uid, segments, start) in items {
                try db.execute(sql: """
                    INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence)
                    VALUES(?,?,?,'fact','Fixture detail','high')
                    """, arguments: [uid, left, run])
                let item = db.lastInsertedRowID
                for segment in segments {
                    try db.execute(sql: """
                        INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote)
                        VALUES(?,?,?,?,'Fixture quote')
                        """, arguments: [item, segment, start, start + 300])
                }
            }
        }

        for drain in 1...2 {
            if drain == 2 { try f.chunk("More on the right.", t0 + 30_000, t0 + 34_000) }
            try f.builder.drain()
            XCTAssertTrue(try lines(f, left).contains { $0.segmentID == 2 && $0.endTime > point })
            XCTAssertFalse(try lines(f, right).contains { $0.segmentID == 2 })
            XCTAssertEqual(try lines(f, right).first?.chunkID, long)
            XCTAssertEqual(try lines(f, right).first?.startTime, point)
            XCTAssertEqual(try f.store.item(uid: "left-item")?.conversationID, left, "drain \(drain)")
            XCTAssertEqual(try f.store.item(uid: "right-item")?.conversationID, right, "drain \(drain)")
            XCTAssertEqual(try f.store.item(uid: "uncertain-item")?.conversationID, left, "drain \(drain)")
        }
    }

    /// Separate refuses a cut that a later line of another stream starts before: the builder would
    /// keep that line on the left.
    func testSeparateRefusesALaterLineThatStartsBeforeTheCut() throws {
        let (f, id, _) = try fixture(after: [("Other stream.", t0 + 12_000, t0 + 20_000, 2)])
        XCTAssertThrowsError(try operations(f).separate(id, atTime: point)) {
            XCTAssertEqual($0 as? ConversationOperations.OperationError, .overlappingLines)
        }
        XCTAssertEqual(try f.store.conversations().count, 1)
    }

    /// The pre-filter's and the learning baseline's counts split the cut chunk where the reader does.
    func testStatsSplitTheCutChunkLikeTheReader() throws {
        let (f, id, _) = try fixture()
        try operations(f).separate(id, atTime: point)
        let rows = try f.store.conversations()
        let stats = try f.database.queue.read { db in
            try rows.map { try ConversationRules.stats(db, start: $0.startTime, end: $0.endTime) }
        }
        XCTAssertEqual(stats.map(\.words), [7, 8])
        let read = try rows.map { try lines(f, $0.id).map(\.text).joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).count }
        XCTAssertEqual(read, [7, 8])
    }

    /// Through the repository's snapshot (its lines carry no words): one recorded line with two sentences
    /// and word timings offers Separate; one sentence, an owner-corrected line (words NULL), or a line
    /// without timings does not; two lines do.
    func testSingleLineOffersSeparateFromTheSnapshot() throws {
        let f = try QueueFixture()
        try timedChunk(f, longChunk, start: t0, end: t0 + 20_000,
                       offsets: [0, 500, 1_000, 1_500, 2_000, 5_000, 5_400, 5_800, 6_200, 10_000, 10_300, 10_600, 10_900])
        try f.builder.drain()
        var card = try XCTUnwrap(cards(f).first)
        XCTAssertNil(card.lines.first?.words, "the snapshot holds no words")
        XCTAssertEqual(card.lines.count, 1)
        XCTAssertTrue(card.canSeparate)

        try f.write { db in try db.execute(sql: "UPDATE transcript_chunk SET words=NULL, owner_edited=1") }
        card = try XCTUnwrap(cards(f).first)
        XCTAssertFalse(card.canSeparate, "owner-corrected, words NULL")

        try f.write { db in try db.execute(sql: "UPDATE transcript_chunk SET owner_edited=0") }
        XCTAssertFalse(try XCTUnwrap(cards(f).first).canSeparate, "no word timings")

        try f.write { db in try db.execute(sql: "UPDATE transcript_chunk SET text='Hello there.'") }
        XCTAssertFalse(try XCTUnwrap(cards(f).first).canSeparate, "one sentence")

        let two = try fixture()
        XCTAssertTrue(try XCTUnwrap(cards(two.f).first).canSeparate, "two lines")
    }
}
